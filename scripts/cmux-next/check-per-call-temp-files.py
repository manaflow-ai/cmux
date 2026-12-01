#!/usr/bin/env python3
"""No temp file per call or per child in the app's sources (fseventsd, 2026-11-30).

Every file the app makes under the temporary directory is a new path fseventsd records and
keeps. The app made an unlinked `mkstemp` file for each child's stdout and stderr
(`cmux-next-proc.XXXXXX`, ProcessRunner) and for each `cmux cloud api` child
(`cmux-machine-io.XXXXXX`, CloudMachineIO); at 10 to 15 Cloud calls a second that was 400+ new
paths a minute, 58-61% of all new paths on the Mac, with fseventsd at 100% CPU and an 11 GB
footprint and the person's input delayed by seconds. A child's output goes through a pipe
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
import os
import re
import sys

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


def check(roots):
    findings = []
    for root in roots:
        for dirpath, _, files in os.walk(root):
            if os.sep + "Sources" + os.sep not in dirpath + os.sep:
                continue
            for filename in sorted(files):
                if not filename.endswith(".swift"):
                    continue
                path = os.path.join(dirpath, filename)
                with open(path, encoding="utf-8") as handle:
                    lines = handle.read().split("\n")
                for index, line in enumerate(lines):
                    if COMMENT_ONLY.match(line) or allowed(lines, index):
                        continue
                    for reason, pattern in PATTERNS:
                        if pattern.search(line):
                            findings.append(f"{path}:{index + 1}: {reason}\n    {line.strip()}")
    return findings


def main(argv):
    roots = argv[1:] or [os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Packages", "macOS")]
    findings = check([os.path.normpath(r) for r in roots])
    for finding in findings:
        print(f"per-call-temp-files: {finding}")
    if findings:
        print(f"check-per-call-temp-files: {len(findings)} finding(s). A temp file per call or per child is a new "
              "path fseventsd records (400+ a minute pinned it at 100% CPU, 2026-11-30). Use a pipe (CmuxNextDaemon "
              "PipeOutput), or a reviewed `// temp-file-allow: <reason>` for a file made once per person action.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
