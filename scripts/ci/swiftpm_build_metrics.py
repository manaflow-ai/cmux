#!/usr/bin/env python3
"""Measure a SwiftPM build step; these receipts never authorize product reuse.

A build that fails at link on objects a kept build directory carried from an
interrupted job has those modules' objects cleared and runs again, once (see
clear_stale_link). A build that crashed or was signalled is never retried.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from build_metrics import command_output  # noqa: E402

_ORIG_COMMAND_OUTPUT = command_output
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def _sha256_file(path: Path) -> str:
    if _HAS_FILE_DIGEST:
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    buf = bytearray(256 << 10)
    view = memoryview(buf)
    with path.open("rb") as fh:
        while True:
            n = fh.readinto(buf)
            if not n:
                break
            h.update(view[:n])
    return h.hexdigest()


SCHEMA = "cmux-next-swiftpm-build/v1"
EXCLUDED = {".git", ".build", "node_modules", ".DS_Store"}
BUILD_ENV = (
    "DEVELOPER_DIR", "SDKROOT", "SWIFT_EXEC", "SWIFTFLAGS", "CC", "CXX",
    "CFLAGS", "CXXFLAGS", "LDFLAGS", "MACOSX_DEPLOYMENT_TARGET", "ARCHS",
)
PROGRESS = re.compile(r"^\[\d+/\d+\] (Compiling|Emitting module|Linking)\b")
UNDEFINED_START = "Undefined symbols for architecture"
UNDEFINED_END = "ld: symbol(s) not found"
UNDEFINED_SYMBOL = re.compile(r'^"(.+)", referenced from:$')
REFERENCING_OBJECT = re.compile(r" in (?:[^\s()]+\()?([^\s()]+\.o)\)?$")
SYMBOL_MODULE = re.compile(r"(?<![\w.])([A-Za-z_]\w*)\.")
EXTENSION_MODULE = re.compile(r"\(extension in ([A-Za-z_]\w*)\):")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
STALE_EXPLICIT_MODULE = re.compile(r"has been modified since the (?:module|precompiled) file")
# A compiler or linker that crashed: its failure is never a stale object's, and a retry could hide it.
CRASH = re.compile(r"Stack dump:|PLEASE submit a bug report|failed due to signal|Fatal error:|"
                   r"terminated by signal|Segmentation fault|Illegal instruction|Abort trap|Bus error|Assertion failed:")
# What clear_stale_link removes from a module's directory: its objects and the driver's incremental state
# (dependency graph, per-file dependencies, diagnostics). The planning files SwiftPM wrote for the module
# (output-file-map.json, sources, module maps, DerivedSources) stay, so a cached build plan still runs;
# with no objects llbuild runs the module's compile again, and with no priors the driver compiles it whole.
CLEARED_SUFFIXES = (".o", ".swiftdeps", ".priors", ".d", ".dia", ".swiftconstvalues", ".swiftdeps~")
PRESERVED_BUILD_ENTRIES = {"artifacts", "checkouts", "repositories", "workspace-state.json", "Package.resolved", "app-ffi-linux"}


def digest(value: object) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def source_identity(root: Path) -> dict:
    """Conservatively identify tracked working bytes plus generated package inputs.

    Use Git object IDs for clean tracked files and actual bytes for dirty files.
    Cover the whole repository (workflow/recipe and pins included), and include
    ignored generated package resources. Exclude build/dependency stores.
    """
    def _rev_info() -> tuple[str | None, str | None]:
        if command_output is _ORIG_COMMAND_OUTPUT:
            revs = command_output("git", "-C", str(root), "rev-parse", "HEAD", "HEAD^{tree}")
            rev_lines = revs.splitlines() if revs else []
            return (rev_lines[0] if len(rev_lines) >= 1 else None, rev_lines[1] if len(rev_lines) >= 2 else None)
        return (
            command_output("git", "-C", str(root), "rev-parse", "HEAD"),
            command_output("git", "-C", str(root), "rev-parse", "HEAD^{tree}"),
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        f_entries = pool.submit(subprocess.check_output, ["git", "-C", str(root), "ls-files", "--stage", "-z"])
        f_dirty = pool.submit(subprocess.check_output, ["git", "-C", str(root), "diff", "HEAD", "--name-only", "-z"])
        f_revs = pool.submit(_rev_info)
        entries = f_entries.result()
        dirty = set(f_dirty.result().split(b"\0"))
        revision, tree = f_revs.result()
    paths: dict[str, tuple[str, str | None]] = {}
    gitlinks: dict[str, str] = {}
    for entry in entries.split(b"\0"):
        if not entry:
            continue
        metadata, name = entry.split(b"\t", 1)
        mode, object_id, stage = metadata.decode().split()
        if stage != "0":
            raise ValueError("unmerged source index")
        relative = os.fsdecode(name)
        if mode == "160000":
            gitlinks[relative] = object_id
        else:
            paths[relative] = (mode, object_id if name not in dirty else None)
    pkgs_dir = root / "Packages"
    if pkgs_dir.is_dir():
        stack = [(os.fspath(pkgs_dir), "Packages/")]
        while stack:
            cur_abs, prefix = stack.pop()
            try:
                with os.scandir(cur_abs) as it:
                    for entry in it:
                        name = entry.name
                        if name in EXCLUDED:
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, prefix + name + "/"))
                        else:
                            paths.setdefault(prefix + name, ("working-file", None))
            except OSError:
                continue

    def _hash_working(relative: str) -> str:
        path = root / relative
        try:
            st = os.lstat(path)
        except OSError:
            st = None
        if st is not None and os.path.islink(path):
            return hashlib.sha256(os.fsencode(os.readlink(path))).hexdigest()
        if st is not None and os.path.isfile(path):
            return _sha256_file(path)
        return hashlib.sha256(b"cmux-missing-working-file").hexdigest()

    sorted_paths = sorted(paths.items())
    working_rels = [relative for relative, (_, object_id) in sorted_paths if not object_id]
    if len(working_rels) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(working_rels))) as pool:
            working_digests = dict(zip(working_rels, pool.map(_hash_working, working_rels)))
    else:
        working_digests = {relative: _hash_working(relative) for relative in working_rels}

    inputs = []
    for relative, (mode, object_id) in sorted_paths:
        if object_id:
            inputs.append([relative, mode, "git-object", object_id])
        else:
            inputs.append([relative, mode, "working-bytes", working_digests[relative]])

    # A dirty submodule's commit alone does not identify its working bytes.
    def _inspect_gitlink(item: tuple[str, str]) -> tuple[str, str, bool]:
        relative, object_id = item
        path = root / relative
        if (path / ".git").exists():
            status = subprocess.check_output(["git", "-C", str(path), "status", "--porcelain", "--untracked-files=normal"])
            actual = subprocess.check_output(["git", "-C", str(path), "rev-parse", "HEAD"], text=True).strip()
            return relative, actual, bool(status)
        return relative, object_id, False

    sorted_gitlinks = sorted(gitlinks.items())
    if len(sorted_gitlinks) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(sorted_gitlinks))) as pool:
            gitlink_rows = list(pool.map(_inspect_gitlink, sorted_gitlinks))
    else:
        gitlink_rows = [_inspect_gitlink(item) for item in sorted_gitlinks]

    dirty_gitlinks = []
    for relative, object_id, is_dirty in gitlink_rows:
        if is_dirty:
            dirty_gitlinks.append(relative)
        inputs.append([relative, "gitlink", object_id])
    return {
        "revision": revision,
        "tree": tree,
        "working_inputs_sha256": digest(inputs),
        "input_count": len(inputs),
        "dirty_submodules": dirty_gitlinks,
        "scope": "all tracked working files and package files except build/dependency stores",
    }


def scratch_state(package: Path) -> dict:
    build = package / ".build"
    target = build.resolve()
    parts = target.parts
    key = None
    if "spm-scratch" in parts:
        index = parts.index("spm-scratch")
        if index + 1 < len(parts):
            key = parts[index + 1]
    markers = {name: (build / name).is_file() for name in ("build.db", "debug.yaml", "workspace-state.json")}
    warm = any(markers.values())
    reason = "warm_state_present_hit_unknown" if warm else "build_directory_absent" if not build.exists() else "no_prior_build_markers"
    return {
        "build_directory": str(target),
        "linked": build.is_symlink(),
        "owned_scratch_key": key,
        "warm_state_present": warm,
        "state_reason": reason,
        "markers": markers,
        "cache_hit": None,
        "cache_hit_reason": "SwiftPM does not report a verified cache hit for this step",
    }


def dependency_state(package: Path) -> dict:
    return {
        name: _sha256_file(package / name) if (package / name).is_file() else None
        for name in ("Package.resolved", ".build/workspace-state.json")
    }


def write_receipt(record: dict, directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{record['role']}.json"
    temporary = path.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    temporary.replace(path)


def write_summary(record: dict) -> None:
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary:
        return
    before = record["scratch_before"]
    events = record["compile_work"]
    with Path(summary).open("a", encoding="utf-8") as output:
        output.write(f"### Next test build: {record['role']}\n\n")
        output.write(f"Build-step elapsed: **{record['build_step_seconds']:.3f} s**; exit: **{record['exit_code']}**.\n\n")
        output.write(f"Warm state before build: **{before.get('warm_state_present', 'unknown')}** ({before.get('state_reason', 'unavailable')}); verified cache hit: **unknown**.\n\n")
        output.write(f"SwiftPM progress events: {events['compiling']} compiling, {events['emitting_module']} emitting module; {events['assessment']}.\n\n")
        output.write(f"Build identity: `{record['build_identity_sha256'] or 'unknown'}`. Receipt and streamed build log are in the job's `cmux-next-build-metrics` artifact.\n\n")
        output.write("Equivalent identities identify candidates for shared builds. Elapsed time is build-step wall time, not redundant compiler CPU or a cache-miss measurement.\n\n")


def observe(function, fallback):
    """Telemetry failures must not prevent or change the build."""
    try:
        return function()
    except Exception as error:
        print(f"::warning::SwiftPM build metrics: {type(error).__name__}: {error}", file=sys.stderr)
        return fallback


def stale_link_modules(build: Path, lines: list[str]) -> list[Path]:
    """The module build directories (<triple>/<config>/<Module>.build) an undefined-symbol
    link failure names: those whose module a missing symbol belongs to (the first qualified
    name in its demangled form: `static CmuxNextAgentPane.AcpmuxStatusClient.call(...)`
    belongs to CmuxNextAgentPane), and those holding an object that references one. When no
    missing symbol belongs to a module of this build (a C symbol, a library the link lacks),
    none: that is not a stale object. An explicit <Module>.build object path scopes that
    reference to its module; a bare object name can identify any module holding that object.

    A kept build directory (owned_spm_scratch.py) can hold objects from a job that was
    cancelled mid-compile. The Swift driver records a module's dependency graph only when
    its compile finishes, so the next job that changes a file back recompiles that file
    but not the files that call it: their objects still reference the cancelled branch's
    signatures, and the link fails on symbols no source in the checkout declares
    (cmux#27302, 2026-10-29: `AcpmuxStatusClient.call(..., requiredCapability:)`, left by a
    cancelled cmux#27017 job on the same runner). Removing those modules' objects and
    incremental state makes SwiftPM compile them whole again.
    """
    module_directories = sorted(path for path in build.glob("*/*/*.build") if path.is_dir())
    modules, objects = set(), set()
    for line in lines:
        text = line.strip()
        symbol = UNDEFINED_SYMBOL.match(text)
        if symbol:
            owner = EXTENSION_MODULE.search(symbol[1]) or SYMBOL_MODULE.search(symbol[1])
            if owner:
                modules.add(owner[1])
            continue
        referencing = REFERENCING_OBJECT.search(text)
        if referencing:
            path = Path(referencing[1])
            owner = next((part for part in reversed(path.parts[:-1])
                          if part != ".build" and part.endswith(".build")), None)
            objects.add((owner, path.name))
    if not any(directory.name[: -len(".build")] in modules for directory in module_directories):
        return []
    return [
        directory for directory in module_directories
        if directory.name[: -len(".build")] in modules or any(
            (owner is None or owner == directory.name) and (directory / name).is_file()
            for owner, name in objects
        )
    ]


def declared_owner(root: Path, lines: list[str]) -> bool:
    """Whether a missing symbol belongs to a module some Package.swift under root/Packages declares
    (`name: "Module"`). Such a symbol is ours, so a link that cannot find it is a stale build, even
    when this build has no <Module>.build directory to clear: a kept build whose module was never
    (re)compiled into it (a dependency package's, `CmuxVisibleRowsTesting`, 2026-11-30)."""
    owners = set()
    for line in lines:
        symbol = UNDEFINED_SYMBOL.match(line.strip())
        if symbol:
            owner = EXTENSION_MODULE.search(symbol[1]) or SYMBOL_MODULE.search(symbol[1])
            if owner:
                owners.add(owner[1])
    if not owners:
        return False
    pkgs_dir = root / "Packages"
    if not pkgs_dir.is_dir():
        return False
    skip = frozenset((".build", "node_modules", ".git"))
    stack = [os.fspath(pkgs_dir)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        if entry.name not in skip:
                            stack.append(entry.path)
                    elif entry.name == "Package.swift":
                        try:
                            with open(entry.path, encoding="utf-8", errors="replace") as fh:
                                text = fh.read()
                        except OSError:
                            continue
                        if any(f'name: "{owner}"' in text for owner in owners):
                            return True
        except OSError:
            continue
    return False


def _unlink_cleared_suffixes(directory: Path) -> bool:
    removed = False
    stack = [os.fspath(directory)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                    elif entry.name.endswith(CLEARED_SUFFIXES) and entry.is_file(follow_symlinks=False):
                        try:
                            os.unlink(entry.path)
                            removed = True
                        except OSError as error:
                            print(f"::warning::could not clear {entry.path}: {error}", file=sys.stderr)
        except OSError:
            continue
    return removed


def clear_whole_build(package: Path) -> list[str]:
    """Remove every module's objects and incremental state under PACKAGE's .build, and the llbuild
    database (build.db), so SwiftPM plans and compiles everything again. Returns what was cleared."""
    build = package / ".build"
    if not build.is_dir():
        return []
    dirs = sorted(path for path in build.glob("*/*/*.build") if path.is_dir())
    if len(dirs) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(dirs))) as pool:
            flags = list(pool.map(_unlink_cleared_suffixes, dirs))
    else:
        flags = [_unlink_cleared_suffixes(d) for d in dirs]
    cleared = [d.relative_to(build).as_posix() for d, removed in zip(dirs, flags) if removed]
    for name in ("build.db", "build.db-wal", "build.db-shm"):
        path = build / name
        if path.is_file():
            try:
                path.unlink()
                if "build.db" not in cleared:
                    cleared.append("build.db")
            except OSError as error:
                print(f"::warning::could not clear {path}: {error}", file=sys.stderr)
    return cleared


def clear_stale_link(package: Path, lines: list[str]) -> list[str]:
    """Remove the objects and incremental state (CLEARED_SUFFIXES) of the module directories
    stale_link_modules names under PACKAGE's .build (a kept scratch directory is reached
    through its link); returns those directories, relative to .build."""
    build = package / ".build"
    if not build.is_dir():
        return []
    dirs = stale_link_modules(build, lines)
    if len(dirs) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(dirs))) as pool:
            flags = list(pool.map(_unlink_cleared_suffixes, dirs))
    else:
        flags = [_unlink_cleared_suffixes(d) for d in dirs]
    return [d.relative_to(build).as_posix() for d, removed in zip(dirs, flags) if removed]


def purge_build_outputs(package: Path) -> list[str]:
    """Clear generated SwiftPM state while keeping dependencies and resolution.

    This mirrors swiftpm_purge_build_outputs in package-test-lane.sh. A restored .build can be a
    symlink into the runner's owned scratch directory, so operate through the link and never remove
    the link itself. The stale explicit-module failure means generated outputs are inconsistent with
    a regenerated header, and one cold rebuild is the supported recovery.
    """
    build = package / ".build"
    if not build.is_dir():
        return []
    targets = [
        entry for entry in sorted(build.iterdir(), key=lambda path: path.name)
        if entry.name not in PRESERVED_BUILD_ENTRIES
    ]

    def _remove_entry(entry: Path) -> str | None:
        try:
            if entry.is_dir() and not entry.is_symlink():
                shutil.rmtree(entry)
            else:
                entry.unlink()
            return entry.name
        except OSError as error:
            print(f"::warning::could not clear {entry}: {error}", file=sys.stderr)
            return None

    if len(targets) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(targets))) as pool:
            removed = list(pool.map(_remove_entry, targets))
    else:
        removed = [_remove_entry(entry) for entry in targets]
    return [name for name in removed if name is not None]


def run_command(command: list[str], log, events: dict) -> tuple[int, list[str], bool, bool, object]:
    """Run COMMAND, streaming its output to stdout and LOG and counting progress into EVENTS.
    Returns its return code, the lines of any undefined-symbol link error, whether the output
    shows a crash (CRASH), whether it reports a stale explicit module, and the log (None once a
    write to it failed)."""
    undefined: list[str] = []
    in_undefined = False
    crashed = False
    stale_explicit_module = False
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    assert process.stdout is not None
    with process.stdout:
        for line in process.stdout:
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
            if log:
                try:
                    log.write(line)
                except OSError:
                    observe(log.close, None)
                    log = None
            text = ANSI.sub("", line.decode("utf-8", errors="replace")).strip()
            if CRASH.search(text):
                crashed = True
            if STALE_EXPLICIT_MODULE.search(text):
                stale_explicit_module = True
            match = PROGRESS.match(text)
            if match:
                events[{"Compiling": "compiling", "Emitting module": "emitting_module", "Linking": "linking"}[match[1]]] += 1
            if text.startswith("Build complete!"):
                events["build_complete_observed"] = True
            if text.startswith(UNDEFINED_START):
                in_undefined = True
            elif in_undefined:
                if text.startswith(UNDEFINED_END):
                    in_undefined = False
                elif len(undefined) < 2000:
                    undefined.append(text)
    return process.wait(), undefined, crashed, stale_explicit_module, log


def retryable(return_code: int, undefined: list[str], crashed: bool) -> bool:
    """Only an ordinary link failure (exit 1, no crash, an undefined-symbol block) is retried. A
    signal (a negative return code, or 128+N from a shell), a crash or any other failure stands."""
    return return_code == 1 and bool(undefined) and not crashed


def cpu_budget() -> int | None:
    """The cores this job may compile with: CMUX_CI_CPU_BUDGET, which the mini's runner hook (glaeda) and a fleet
    worker set to the cores they admitted the job with. Anything but a positive count is no budget."""
    value = os.environ.get("CMUX_CI_CPU_BUDGET", "")
    return int(value) if value.isdigit() and int(value) > 0 else None


def with_cpu_budget(command: list[str], budget: int | None) -> list[str]:
    """`swift build` or `swift test` with --jobs of the budget, unless the command already sets its jobs.

    Uncapped, SwiftPM starts one compile task per core of the host whatever it shares the host with: on
    2026-11-23 two generated-files builds held one 14-core mini at a load of 261 beside jobs
    capped at 3 to 6. swift-test-debug-info.sh passes the same --jobs for the suite steps.
    """
    if budget is None or command[:1] != ["swift"] or command[1:2] not in (["build"], ["test"]):
        return command
    if any(word in ("--jobs", "-j") or word.startswith(("--jobs=", "-j=")) for word in command[2:]):
        return command
    return [*command, "--jobs", str(budget)]


def run_build(role: str, directory: Path, command: list[str]) -> int:
    setup_start = time.monotonic()
    package = Path.cwd()
    # The receipt keeps the command as written (and so the build's identity); the run adds the job's --jobs.
    budget = cpu_budget()
    capped = with_cpu_budget(command, budget)
    root_text = command_output("git", "rev-parse", "--show-toplevel")
    root = Path(root_text) if root_text else package
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        f_source = pool.submit(observe, lambda: source_identity(root), {"error": "source identity unavailable"})
        f_swift = pool.submit(command_output, "swift", "--version")
        f_xcode = pool.submit(command_output, "xcodebuild", "-version")
        f_sdk_ver = pool.submit(command_output, "xcrun", "--sdk", "macosx", "--show-sdk-version")
        f_sdk_bld = pool.submit(command_output, "xcrun", "--sdk", "macosx", "--show-sdk-build-version")
        f_scratch = pool.submit(observe, lambda: scratch_state(package), {})
        f_deps = pool.submit(observe, lambda: dependency_state(package), {})
        source = f_source.result()
        toolchain = {
            "swift": f_swift.result(),
            "xcode": f_xcode.result(),
            "sdk_version": f_sdk_ver.result(),
            "sdk_build": f_sdk_bld.result(),
            "os": platform.system(), "arch": platform.machine(),
        }
        scratch_before = f_scratch.result()
        deps_before = f_deps.result()
    build_environment = {name: os.environ[name] for name in BUILD_ENV if name in os.environ}
    record = {
        "schema": SCHEMA, "role": role, "command": command, "cpu_budget": budget,
        "source": source, "toolchain": toolchain,
        "build_environment_sha256": digest(build_environment),
        "build_environment_names": sorted(build_environment),
        "package": os.path.relpath(package, root),
        "runner": os.environ.get("RUNNER_NAME"),
        "run_id": os.environ.get("GITHUB_RUN_ID"), "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT"),
        "scratch_before": scratch_before,
        "dependencies_before": deps_before,
        "web_bundle_restore": {
            "outcome": os.environ.get("CMUX_METRICS_WEB_CACHE_OUTCOME") or None,
            "cache_hit": os.environ.get("CMUX_METRICS_WEB_CACHE_HIT") or None,
        },
        "status": "running",
    }
    observe(lambda: write_receipt(record, directory), None)
    log = observe(lambda: (directory / f"{role}.log").open("wb"), None)
    events = {"parser": "swiftpm-progress/v1", "compiling": 0, "emitting_module": 0, "linking": 0, "build_complete_observed": False}
    record["measurement_setup_seconds"] = round(time.monotonic() - setup_start, 6)
    start = time.monotonic()
    retry = {"detected": False, "cleared": [], "first_exit_code": None, "crashed": False}
    stale_module_retry = {"detected": False, "cleared": [], "first_exit_code": None, "crashed": False}
    attempts = 0
    attempt_costs = []
    try:
        while True:
            attempts += 1
            # Child CPU excludes the metadata probes above. Keep a failed
            # attempt separate even when the stale-object retry succeeds.
            started = time.monotonic()
            before = observe(os.times, None)
            return_code, undefined, crashed, stale_explicit_module, log = run_command(capped, log, events)
            after = observe(os.times, None)
            attempt_costs.append({
                "process_return_code": return_code,
                "wall_seconds": round(time.monotonic() - started, 6),
                "child_user_seconds": round(after.children_user - before.children_user, 6) if before and after else None,
                "child_system_seconds": round(after.children_system - before.children_system, 6) if before and after else None,
            })
            retry["crashed"] = retry["crashed"] or crashed
            stale_module_retry["crashed"] = stale_module_retry["crashed"] or crashed
            if attempts == 1 and return_code != 0 and stale_explicit_module and not crashed:
                stale_module_retry["detected"] = True
                stale_module_retry["first_exit_code"] = return_code
                stale_module_retry["cleared"] = observe(lambda: purge_build_outputs(package), [])
                print("::warning title=Stale precompiled module::the warm SwiftPM build read a stale explicit "
                      f"module; cleared {', '.join(stale_module_retry['cleared']) or 'no generated outputs'} "
                      "and building again once", file=sys.stderr)
                sys.stdout.flush()
                continue
            if attempts > 1 or not retryable(return_code, undefined, crashed):
                break
            retry["detected"] = True
            retry["first_exit_code"] = return_code
            retry["cleared"] = observe(lambda: clear_stale_link(package, undefined), [])
            if not retry["cleared"] and observe(lambda: declared_owner(root, undefined), False):
                retry["cleared"] = observe(lambda: clear_whole_build(package), [])
            if not retry["cleared"]:
                print("::warning title=SwiftPM link::no missing symbol belongs to a module of this build; not retried",
                      file=sys.stderr)
                break
            print(f"::warning title=Stale SwiftPM objects::the link failed on undefined symbols; cleared "
                  f"{', '.join(retry['cleared'])} and building again once", file=sys.stderr)
            sys.stdout.flush()
    except OSError as error:
        print(f"{command[0]}: {error}", file=sys.stderr)
        return_code = 127 if isinstance(error, FileNotFoundError) else 126
    finally:
        elapsed = time.monotonic() - start
        if log:
            observe(log.close, None)
    exit_code = 128 - return_code if return_code < 0 else return_code
    events["assessment"] = "compile_progress_observed" if events["compiling"] or events["emitting_module"] else "no_compile_progress_observed" if events["build_complete_observed"] else "unknown"
    record.update({
        "status": "completed", "exit_code": exit_code, "process_return_code": return_code,
        "build_step_seconds": round(elapsed, 6), "compile_work": events,
        "attempts": attempts, "attempt_costs": attempt_costs, "stale_link_retry": retry,
        "stale_explicit_module_retry": stale_module_retry,
        "scratch_after": observe(lambda: scratch_state(package), {}),
        "dependencies_after": observe(lambda: dependency_state(package), {}),
    })
    record["build_inputs_sha256"] = digest({
        "working_inputs": source.get("working_inputs_sha256"), "command": command,
        "package": record["package"], "resolved_dependencies": record["dependencies_after"].get("Package.resolved"),
    }) if source.get("working_inputs_sha256") and not source.get("dirty_submodules") else None
    record["compatibility_missing"] = [name for name, value in toolchain.items() if not value]
    record["compatibility_sha256"] = digest({
        "toolchain": toolchain, "environment": record["build_environment_sha256"],
        "package_path": str(package), "workspace_state": record["dependencies_after"].get(".build/workspace-state.json"),
    }) if not record["compatibility_missing"] else None
    record["build_identity_sha256"] = digest({
        "inputs": record["build_inputs_sha256"], "compatibility": record["compatibility_sha256"],
    }) if record["build_inputs_sha256"] and record["compatibility_sha256"] else None
    observe(lambda: write_receipt(record, directory), None)
    observe(lambda: write_summary(record), None)
    return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--role", required=True, choices=("swift-test", "daemon-test", "generated-files"))
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a build command is required after --")
    return run_build(args.role, args.output_dir, command)


if __name__ == "__main__":
    sys.exit(main())
