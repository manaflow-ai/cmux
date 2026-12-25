#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-no-process-scan.py holds it):
# guard-inputs: cmux-tui/crates/**/*.rs Packages/macOS/**/*.swift cmux-tui/**/Cargo.toml
"""NO-PROCESS-SCAN ratchet (plans/cmux-next/pty-holder.md, section 4).

cmux-next never finds terminals, agents or their state by scanning
processes. Terminal and agent holders register themselves; the daemon
reattaches through the registry and their sockets, and agents report
themselves through hooks and OSC 7501. Process scans were the source of
lag, hangs and wrong answers in the classic app.

This guard fails on a process-scanning API in product code:
  - enumeration: proc_listpids, proc_listallpids, proc_listchildpids,
    proc_listpgrppids, sysctl KERN_PROC_ALL/UID/RUID/PGRP/TTY/SESSION,
    spawning ps, pgrep, pkill, pidof or lsof (any path, as a const or as
    an argument), Toolhelp32 snapshots, (K32)EnumProcesses,
    WTSEnumerateProcesses, NtQuerySystemInformation, walking /proc,
    NSWorkspace.runningApplications, and the sysinfo, procfs, libproc,
    darwin-libproc, heim or remoteprocess crates (as code paths and as
    Cargo.toml dependencies);
  - walking a process tree: pbi_ppid, e_ppid;
  - reading another process to decide what it is: KERN_PROCARGS2,
    /proc/<pid>/{cmdline,environ,exe,comm,cwd,stat,status,task,fd,...},
    proc_pidpath, proc_name, PROC_PIDVNODEPATHINFO, PROC_PIDLISTFDS,
    proc_pidfdinfo.
The guard matches APIs, not intent: it does not see whether a pid is this
process, a held child or a foreign one. APIs that are almost only used on
this process or a held child (waitpid, pidfds, kill(pid, 0), tcgetpgrp,
/proc/self, sysctl KERN_PROC_PID) are not in the list. A reviewed use of a
listed API (peer authentication of one connected socket, a held child) gets
a `keep` row, in a commit with the line
`Process-scan-OK: <path> <lines> <reviewer or review id>` (prepush-gate.py
reads it, in the hook and in CI).

Existing sites are listed in scripts/cmux-next/process-scan-baseline.tsv
with the number of matching lines per file, a class (`remove` = planned
removal, `keep` = a reviewed exception) and the bead or reason. A file with
more matches than its baseline, or with matches and no baseline row, fails.
A file with fewer matches than its baseline also fails until the baseline
is lowered, so the ratchet only goes down.

Usage: scripts/cmux-next/check-no-process-scan.py [repo-root] [--list]
  --list  print every matching line (for the audit) and exit 0.
"""

from __future__ import annotations

import contextlib
import importlib.util
import multiprocessing
import os
import re
import sys
import threading

SCOPES = (
    ("cmux-tui/crates", (".rs",)),
    ("Packages/macOS", (".swift",)),
)
SKIP_DIRS = {"target", ".build", "tests", "Tests", "node_modules", "fixtures", "benches"}
BASELINE = "scripts/cmux-next/process-scan-baseline.tsv"

PATTERNS = [
    r"\bproc_list(all)?pids\b",
    r"\bproc_listchildpids\b",
    r"\bproc_listpgrppids\b",
    r"\bKERN_PROC_(ALL|UID|RUID|PGRP|TTY|SESSION)\b",
    r"\bKERN_PROCARGS2?\b",
    r"\bproc_pidpath\b",
    r"\bproc_name\b",
    r"\bPROC_PIDVNODEPATHINFO\b",
    r"\bPROC_PIDLISTFDS\b",
    r"\bproc_pidfdinfo\b",
    # Parent links: walking up or down a process tree.
    r"\b(pbi_ppid|e_ppid)\b",
    # Spawning a process lister, by any path, through env/sh, or as an argument.
    r"""Command::new\(\s*"(?:[\w./-]*/)?(ps|pgrep|pkill|pidof|lsof)"\s*\)""",
    r"""\.args?\(\s*\[?\s*"(ps|pgrep|pkill|pidof|lsof)[\s"]""",
    r"""\barguments\s*=\s*\[\s*"(ps|pgrep|pkill|pidof|lsof)[\s"]""",
    r"""\"(ps|pgrep|pkill|pidof|lsof)\s+-""",
    r"""(executableURL|launchPath)\s*=.*"(/bin/ps|/usr/bin/pgrep|/usr/bin/pkill|/usr/sbin/lsof)""",
    r"""const\s+\w+\s*:\s*&str\s*=\s*"(?:[\w./-]*/)?(ps|pgrep|pkill|pidof|lsof)"\s*;""",
    r"\bTH32CS_SNAPPROCESS\b",
    r"\bProcess32(First|Next)W?\b",
    r"\b(K32)?EnumProcesses\b",
    r"\bWTSEnumerateProcesses",
    r"\bNtQuerySystemInformation\b",
    r"\b(sysinfo|procfs|libproc|darwin_libproc|heim|remoteprocess)::",
    r"""(read_dir|Path::new|PathBuf::from)\(\s*"/proc/?"\s*\)""",
    r"""/proc/\{[^}]*\}/(cmdline|environ|exe|comm|cwd|stat|statm|status|task|fd|root|cgroup)""",
    r"""/proc/net/""",
    r"\brunningApplications\b",
]
BANNED_CRATES = re.compile(
    r"""^\s*(sysinfo|procfs|libproc|darwin-libproc|heim|heim-process|remoteprocess)\s*=""", re.M
)
REGEX = re.compile("|".join(f"(?:{p})" for p in PATTERNS))
COMMENT = re.compile(r"^\s*(//|/\*|\*(\s|/|$))")
# Every branch in PATTERNS requires at least one of these ASCII literals.
_BYTE_NEEDLES = (
    b"proc_list",
    b"KERN_PROC",
    b"proc_pid",
    b"proc_name",
    b"PROC_PID",
    b"_ppid",
    b'"ps',
    b'/ps"',
    b"/bin/ps",
    b"pgrep",
    b"pkill",
    b"pidof",
    b"lsof",
    b"TH32CS_SNAPPROCESS",
    b"Process32",
    b"EnumProcesses",
    b"WTSEnumerateProcesses",
    b"NtQuerySystemInformation",
    b"sysinfo::",
    b"procfs::",
    b"libproc::",
    b"heim::",
    b"remoteprocess::",
    b"/proc",
    b"runningApplications",
)
def _has_byte_needle(raw: bytes) -> bool:
    """Factored C-fastsearch check covering every literal in _BYTE_NEEDLES (avoids 26-branch NFA scan)."""
    if b"proc" in raw:
        if (
            b"proc_list" in raw
            or b"proc_pid" in raw
            or b"proc_name" in raw
            or b"/proc" in raw
            or b"procfs::" in raw
            or b"libproc::" in raw
            or b"remoteprocess::" in raw
        ):
            return True
    if b"PROC" in raw:
        if b"KERN_PROC" in raw or b"PROC_PID" in raw or b"TH32CS_SNAPPROCESS" in raw:
            return True
    if b"Process" in raw:
        if b"Process32" in raw or b"EnumProcesses" in raw or b"WTSEnumerateProcesses" in raw:
            return True
    return (
        b"_ppid" in raw
        or b'"ps' in raw
        or b'/ps"' in raw
        or b"/bin/ps" in raw
        or b"pgrep" in raw
        or b"pk" b"ill" in raw
        or b"pidof" in raw
        or b"lsof" in raw
        or b"NtQuerySystemInformation" in raw
        or b"sysinfo::" in raw
        or b"heim::" in raw
        or b"runningApplications" in raw
    )


def _has_str_needle(line: str) -> bool:
    if "proc" in line:
        if (
            "proc_list" in line
            or "proc_pid" in line
            or "proc_name" in line
            or "/proc" in line
            or "procfs::" in line
            or "libproc::" in line
            or "remoteprocess::" in line
        ):
            return True
    if "PROC" in line:
        if "KERN_PROC" in line or "PROC_PID" in line or "TH32CS_SNAPPROCESS" in line:
            return True
    if "Process" in line:
        if "Process32" in line or "EnumProcesses" in line or "WTSEnumerateProcesses" in line:
            return True
    return (
        "_ppid" in line
        or '"ps' in line
        or '/ps"' in line
        or "/bin/ps" in line
        or "pgrep" in line
        or "pk" "ill" in line
        or "pidof" in line
        or "lsof" in line
        or "NtQuerySystemInformation" in line
        or "sysinfo::" in line
        or "heim::" in line
        or "runningApplications" in line
    )


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    """Yield a bounded fork pool, closing/joining on normal exit and terminating/joining on BaseException."""
    if workers < 2 or not hasattr(os, "fork"):
        yield None
        return
    try:
        pool = multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        yield None
        return
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


def load_test_modules():
    """rust_test_modules.py beside this file (a checkout's, or the installed copy's): `-I` puts no
    folder on sys.path. It names the files a `#[cfg(test)] mod name;` makes test code."""
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(here, "rust_test_modules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_PROCESS_SCAN_WORK: list[tuple[str, str, bool, bool]] | None = None
_PROCESS_SCAN_RTM = None


def _scan_process_slice(
    bounds: tuple[int, int],
) -> tuple[list[tuple[str, str, bool, list[tuple[int, str]]]], set[str], set[str]]:
    start, end = bounds
    work = _PROCESS_SCAN_WORK
    assert work is not None
    return _scan_process_chunk(work[start:end], _PROCESS_SCAN_RTM)


def _scan_process_chunk(
    items: list[tuple[str, str, bool, bool]],
    rtm=None,
) -> tuple[list[tuple[str, str, bool, list[tuple[int, str]]]], set[str], set[str]]:
    out: list[tuple[str, str, bool, list[tuple[int, str]]]] = []
    local_rtm = rtm.TestModules() if rtm is not None else None
    comment_match = COMMENT.match
    regex_search = REGEX.search
    for path, rel, scan_proc, check_rtm in items:
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        decoded: str | None = None
        if check_rtm and local_rtm is not None and b"#[cfg(" in raw and b"mod " in raw:
            decoded = raw.decode("utf-8", errors="replace")
            local_rtm._add_decls(path, decoded)
        if not scan_proc or not _has_byte_needle(raw):
            continue
        text = decoded if decoded is not None else raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        file_hits: list[tuple[int, str]] = []
        for number, line in enumerate(text.split("\n"), 1):
            if not _has_str_needle(line):
                continue
            if comment_match(line):
                continue
            if regex_search(line):
                file_hits.append((number, line.rstrip()))
        if file_hits:
            out.append((rel, path, path.endswith(".rs"), file_hits))
    if local_rtm is not None:
        return out, local_rtm.files, local_rtm.folders
    return out, set(), set()


def scan(root: str) -> dict[str, list[tuple[int, str]]]:
    global _PROCESS_SCAN_WORK, _PROCESS_SCAN_RTM
    hits: dict[str, list[tuple[int, str]]] = {}
    root_prefix = root.rstrip(os.sep) + os.sep
    prefix_len = len(root_prefix)
    # Each item is (path, rel, scan_for_process_apis, collect_rust_test_mod_decls) so Rust files
    # are walked and read once in a single fork pool instead of twice (rust_test_modules + scan).
    work: list[tuple[str, str, bool, bool]] = []
    skip_with_tests = SKIP_DIRS | {"tests", "Tests"}
    rtm = None
    test_modules = None
    for scope, exts in SCOPES:
        base = os.path.join(root, scope)
        if not os.path.isdir(base):
            continue
        is_rust_scope = ".rs" in exts
        if is_rust_scope:
            rtm = load_test_modules()
            test_modules = rtm.TestModules()
            rtm_skip = rtm.SKIP_DIRS
            # Track whether current dir is inside a skipped-for-proc-scan subdir or dot-dir.
            stack_rs: list[tuple[str, bool, bool]] = [(base, False, False)]
            while stack_rs:
                dirpath, in_proc_skip, in_dot = stack_rs.pop()
                subdirs_rs: list[tuple[str, str, bool, bool]] = []
                file_entries_rs: list[tuple[str, str]] = []
                try:
                    with os.scandir(dirpath) as it:
                        for entry in it:
                            name = entry.name
                            try:
                                is_dir = entry.is_dir(follow_symlinks=True)
                            except OSError:
                                continue
                            if is_dir:
                                if entry.is_symlink() or name in rtm_skip:
                                    continue
                                next_proc_skip = in_proc_skip or (name in skip_with_tests)
                                next_dot = in_dot or name.startswith(".")
                                if next_proc_skip and next_dot:
                                    continue
                                subdirs_rs.append((name, entry.path, next_proc_skip, next_dot))
                                continue
                            if not name.endswith(".rs"):
                                continue
                            try:
                                if not entry.is_file(follow_symlinks=True):
                                    continue
                            except OSError:
                                continue
                            file_entries_rs.append((name, entry.path))
                except OSError:
                    continue
                subdirs_rs.sort(reverse=True)
                for _, p, ps, dt in subdirs_rs:
                    stack_rs.append((p, ps, dt))
                file_entries_rs.sort()
                for name, path in file_entries_rs:
                    if rtm.is_test_name(name):
                        if not in_dot:
                            test_modules._add_folder(rtm.module_folder(path))
                        continue
                    rel = (
                        path[prefix_len:].replace(os.sep, "/")
                        if path.startswith(root_prefix)
                        else os.path.relpath(path, root).replace(os.sep, "/")
                    )
                    scan_proc = (not in_proc_skip) and ("/tests/" not in rel) and ("/Tests/" not in rel)
                    check_rtm = not in_dot
                    if scan_proc or check_rtm:
                        work.append((path, rel, scan_proc, check_rtm))
            continue
        stack = [base]
        while stack:
            dirpath = stack.pop()
            subdirs: list[tuple[str, str]] = []
            file_entries: list[tuple[str, str]] = []
            try:
                with os.scandir(dirpath) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if not entry.is_symlink() and name not in skip_with_tests:
                                subdirs.append((name, entry.path))
                            continue
                        if not name.endswith(exts):
                            continue
                        if name.endswith("Tests.swift"):
                            continue
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        file_entries.append((name, entry.path))
            except OSError:
                continue
            subdirs.sort(reverse=True)
            stack.extend(p for _, p in subdirs)
            file_entries.sort()
            for _, path in file_entries:
                rel = (
                    path[prefix_len:].replace(os.sep, "/")
                    if path.startswith(root_prefix)
                    else os.path.relpath(path, root).replace(os.sep, "/")
                )
                if "/tests/" in rel or "/Tests/" in rel:
                    continue
                work.append((path, rel, True, False))
    workers = min(os.cpu_count() or 1, 8)
    raw_hits: list[tuple[str, str, bool, list[tuple[int, str]]]] = []
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_process_slice", None) is _scan_process_slice
    ):
        chunk_size = max(128, (len(work) + workers * 2 - 1) // (workers * 2))
        bounds = [(i, min(i + chunk_size, len(work))) for i in range(0, len(work), chunk_size)]
        prev_work = _PROCESS_SCAN_WORK
        prev_rtm = _PROCESS_SCAN_RTM
        _PROCESS_SCAN_WORK = work
        _PROCESS_SCAN_RTM = rtm
        try:
            with _managed_fork_pool(workers) as pool:
                if pool is not None:
                    for batch, r_files, r_folders in pool.map(_scan_process_slice, bounds):
                        raw_hits.extend(batch)
                        if test_modules is not None:
                            test_modules.files.update(r_files)
                            for folder in r_folders:
                                test_modules._add_folder(folder)
                else:
                    batch, r_files, r_folders = _scan_process_chunk(work, rtm)
                    raw_hits.extend(batch)
                    if test_modules is not None:
                        test_modules.files.update(r_files)
                        for folder in r_folders:
                            test_modules._add_folder(folder)
        finally:
            _PROCESS_SCAN_WORK = prev_work
            _PROCESS_SCAN_RTM = prev_rtm
    else:
        batch, r_files, r_folders = _scan_process_chunk(work, rtm)
        raw_hits.extend(batch)
        if test_modules is not None:
            test_modules.files.update(r_files)
            for folder in r_folders:
                test_modules._add_folder(folder)
    for rel, path, is_rust_hit, file_hits in raw_hits:
        if is_rust_hit and test_modules is not None and test_modules.contains(path):
            continue
        hits.setdefault(rel, []).extend(file_hits)
    return hits


def banned_dependencies(root: str) -> list[str]:
    found = []
    base = os.path.join(root, "cmux-tui")
    if not os.path.isdir(base):
        return found
    skip = {"target", ".build", "node_modules"}
    stack = [base]
    while stack:
        dirpath = stack.pop()
        subdirs: list[tuple[str, str]] = []
        cargo_path: str | None = None
        try:
            with os.scandir(dirpath) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if not entry.is_symlink() and name not in skip:
                            subdirs.append((name, entry.path))
                        continue
                    if name == "Cargo.toml":
                        try:
                            if entry.is_file(follow_symlinks=True):
                                cargo_path = entry.path
                        except OSError:
                            pass
        except OSError:
            continue
        subdirs.sort(reverse=True)
        stack.extend(p for _, p in subdirs)
        if cargo_path is not None:
            with open(cargo_path, encoding="utf-8", errors="replace") as f:
                for match in BANNED_CRATES.finditer(f.read()):
                    found.append(f"{os.path.relpath(cargo_path, root)}: {match.group(1)}")
    return found


def read_baseline(root: str) -> dict[str, tuple[int, str, str]]:
    rows: dict[str, tuple[int, str, str]] = {}
    path = os.path.join(root, BASELINE)
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 4 or parts[2] not in ("remove", "keep") or not parts[1].isdigit():
                print(f"check-no-process-scan: bad baseline row: {line!r}", file=sys.stderr)
                sys.exit(2)
            rows[parts[0]] = (int(parts[1]), parts[2], parts[3])
    return rows


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0]) if args else os.getcwd()
    hits = scan(root)
    if "--list" in argv:
        for rel, found in sorted(hits.items()):
            for number, line in found:
                print(f"{rel}:{number}: {line.strip()}")
        return 0
    baseline = read_baseline(root)
    status = 0
    for dependency in banned_dependencies(root):
        status = 1
        print(
            f"check-no-process-scan: {dependency} is a process-listing crate. cmux-next never "
            "scans processes (plans/cmux-next/pty-holder.md).",
            file=sys.stderr,
        )
    for rel, found in sorted(hits.items()):
        allowed = baseline.get(rel, (0, "", ""))[0]
        if len(found) > allowed:
            status = 1
            print(
                f"check-no-process-scan: {rel} has {len(found)} process-scan line(s), baseline {allowed}. "
                "cmux-next never scans processes (plans/cmux-next/pty-holder.md): use the holder "
                "registry, a socket connect, hook/OSC 7501 reports or the PTY you hold.",
                file=sys.stderr,
            )
            for number, line in found:
                print(f"  {rel}:{number}: {line.strip()}", file=sys.stderr)
    for rel, (allowed, _, _) in sorted(baseline.items()):
        count = len(hits.get(rel, []))
        if count < allowed:
            status = 1
            print(
                f"check-no-process-scan: {rel} now has {count} process-scan line(s), baseline {allowed}. "
                f"Lower its row in {BASELINE} to {count}" + (" (delete the row)" if count == 0 else "") + ".",
                file=sys.stderr,
            )
    if status == 0:
        print(f"check-no-process-scan: ok ({sum(len(v) for v in hits.values())} baselined line(s) in {len(hits)} file(s))")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
