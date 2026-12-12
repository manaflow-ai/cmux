#!/usr/bin/env python3
"""Link a live code build's executable again with a new interposable list, by itself.

usage: relink.py LOG EXE LIST [--out PATH]

LOG is the reload's xcodebuild log, EXE the executable its Ld step wrote, LIST the new list. The link is
the logged Ld command with the list swapped in (or added), run in the logged directory. --out writes it
elsewhere (a check that leaves the build alone). EXE may be a copy of the built app (a kept bundle,
scripts/live-code/build.sh): with no Ld step for EXE itself, the last one that wrote an app executable of
EXE's name is linked, into EXE. Exit 0 when the link ran and wrote the output; 2 when the log has no such
Ld step (the caller builds again instead); else the linker's status.
"""
import os
import shlex
import subprocess
import sys
import time


def find_link(log: str, exe: str):
    """The last Ld step whose -o is EXE, else the last whose -o is an app executable named as EXE:
    (directory, argv, exact)."""
    want = os.path.realpath(exe)
    found = None
    same_name = None
    with open(log, errors="replace") as f:
        lines = iter(f)
        for line in lines:
            if not line.startswith("Ld "):
                continue
            cwd, argv = None, None
            for body in lines:
                body = body.strip()
                if not body:
                    break
                if body.startswith("cd ") and cwd is None:
                    cwd = shlex.split(body[3:])[0]
                elif argv is None and not body.startswith(("export ", "builtin-")):
                    try:
                        argv = shlex.split(body)
                    except ValueError:
                        argv = None
            if not argv or "-o" not in argv:
                continue
            out = os.path.realpath(os.path.join(cwd or ".", argv[argv.index("-o") + 1]))
            if out == want:
                found = (cwd, argv, True)
            elif os.path.basename(out) == os.path.basename(want) and ".app/Contents/MacOS/" in out:
                same_name = (cwd, argv, False)
    return found or same_name


def with_list(argv: list[str], new: str) -> list[str]:
    argv = list(argv)
    for i, arg in enumerate(argv[:-2]):
        if arg == "-interposable_list" and argv[i + 1] == "-Xlinker":
            argv[i + 2] = new
            return argv
    return argv + ["-Xlinker", "-interposable_list", "-Xlinker", new]


def main() -> int:
    args = sys.argv[1:]
    out = None
    if "--out" in args:
        i = args.index("--out")
        out = args[i + 1]
        del args[i:i + 2]
    if len(args) != 3:
        print(__doc__, file=sys.stderr)
        return 64
    log, exe, new = args
    link = find_link(log, exe)
    if link is None:
        print(f"relink: no Ld step for {exe} in {log}", file=sys.stderr)
        return 2
    cwd, argv, exact = link
    argv = with_list(argv, os.path.abspath(new))
    if not out and not exact:
        out = exe
    if out:
        argv[argv.index("-o") + 1] = os.path.abspath(out)
    started = time.monotonic()
    rc = subprocess.run(argv, cwd=cwd).returncode
    print(f"relink: linked {'again' if rc == 0 else 'FAILED (exit %d)' % rc} in {time.monotonic() - started:.1f} s", file=sys.stderr)
    return rc


if __name__ == "__main__":
    sys.exit(main())
