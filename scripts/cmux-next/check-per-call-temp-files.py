#!/usr/bin/env python3
"""No temp file per call or per child in the app's sources (fseventsd).

Every file the app makes under the temporary directory is a new path fseventsd records and
keeps. The app made an unlinked `mkstemp` file for each child's stdout and stderr
(`cmux-next-proc.XXXXXX`, ProcessRunner) and for each `cmux cloud api` child
(`cmux-machine-io.XXXXXX`, CloudMachineIO). At a steady call rate that is a stream of new paths
that keeps fseventsd busy and slows the person's input. A child's output goes through a pipe
(CmuxNextDaemon `PipeOutput`); a Cloud API call goes on the app's daemon connection
(`CloudAPISocketCall`).

This refuses, in every `Sources/` directory under the given roots (default: Packages/macOS):
  - `mkstemp(` / `mkstemps(` / `mkostemp(` (a unique temp file, the per-call pattern);
  - `Process.standardOutput` or `standardError` set to a FileHandle opened on a file
    (`FileHandle(forWritingTo:` / `forWritingAtPath:` on the same or the line before).
A reviewed exception carries `// temp-file-allow: <reason>` on the line or the comment line
directly above (a file made once per person action, never per call or per child). Exit 1 with
one line per finding.

Usage: check-per-call-temp-files.py [ROOT ...]
"""
import multiprocessing
import os
import re
import sys
import threading

ALLOW = re.compile(r"//\s*temp-file-allow:\s*\S")
COMMENT_ONLY = re.compile(r"^\s*(//|\*|/\*)")
PATTERNS = [
    ("a unique temp file (mkstemp) per call: use a pipe (PipeOutput) or the daemon connection",
     re.compile(r"(^|[^.\w])mk(o?stemps?|stemp)\(")),
    ("a child's output into a file: use a pipe (PipeOutput)",
     re.compile(r"\.standard(Output|Error)\s*=\s*(try\??\s*)?FileHandle\(forWriting(To|AtPath):")),
]


def allowed(lines, index):
    if ALLOW.search(lines[index]):
        return True
    return index > 0 and COMMENT_ONLY.match(lines[index - 1]) is not None and ALLOW.search(lines[index - 1]) is not None


_SKIP_DIRS = frozenset((".build", ".git", "node_modules"))


def _scan_temp_files_chunk(paths):
    findings = []
    for path in paths:
        with open(path, "rb") as handle:
            raw = handle.read()
        has_mk = b"stemp(" in raw or b"stemps(" in raw
        has_fh = b"FileHandle(forWriting" in raw
        if not has_mk and not has_fh:
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        active = [
            entry for entry, ok in zip(PATTERNS, (has_mk, has_fh))
            if ok and entry[1].search(text)
        ]
        if not active:
            continue
        lines = text.split("\n")
        for index, line in enumerate(lines):
            if COMMENT_ONLY.match(line) or allowed(lines, index):
                continue
            for reason, pattern in active:
                if pattern.search(line):
                    findings.append(f"{path}:{index + 1}: {reason}\n    {line.strip()}")
    return findings


def check(roots):
    paths = []
    sources_seg = os.sep + "Sources" + os.sep
    for root in roots:
        root_str = os.fspath(root)
        if not os.path.isdir(root_str):
            continue
        stack = [(root_str, sources_seg in (root_str + os.sep))]
        while stack:
            cur, in_sources = stack.pop()
            subdirs = []
            swifts = []
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in _SKIP_DIRS:
                                    subdirs.append((entry.path, in_sources or name == "Sources"))
                            elif in_sources and name.endswith(".swift"):
                                swifts.append(entry.path)
                        except OSError:
                            pass
            except OSError:
                continue
            if swifts:
                swifts.sort()
                paths.extend(swifts)
            if subdirs:
                for item in reversed(subdirs):
                    stack.append(item)
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(paths) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_temp_files_chunk", None) is _scan_temp_files_chunk
    ):
        chunk_size = max(64, (len(paths) + workers * 4 - 1) // (workers * 4))
        chunks = [paths[i:i + chunk_size] for i in range(0, len(paths), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                parts = pool.map(_scan_temp_files_chunk, chunks)
                pool.close()
                pool.join()
        except (OSError, ValueError):
            parts = [_scan_temp_files_chunk(paths)]
    else:
        parts = [_scan_temp_files_chunk(paths)]
    findings = []
    for part in parts:
        findings.extend(part)
    return findings


def main(argv):
    roots = argv[1:] or [os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Packages", "macOS")]
    findings = check([os.path.normpath(r) for r in roots])
    for finding in findings:
        print(f"per-call-temp-files: {finding}")
    if findings:
        print(f"check-per-call-temp-files: {len(findings)} finding(s). A temp file per call or per child is a new "
              "path fseventsd records. Use a pipe (CmuxNextDaemon "
              "PipeOutput), or a reviewed `// temp-file-allow: <reason>` for a file made once per person action.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
