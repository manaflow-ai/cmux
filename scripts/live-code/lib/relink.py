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
import mmap
import os
import shlex
import subprocess
import sys
import time


def find_link(log: str, exe: str):
    """The last Ld step whose -o is EXE, else the last whose -o is an app executable named as EXE:
    (directory, argv, exact)."""
    want = os.path.realpath(exe)
    want_base = os.path.basename(want)
    found = None
    same_name = None
    with open(log, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        if size == 0:
            return None
        try:
            buf = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
            is_mmap = True
        except (OSError, ValueError):
            buf = f.read()
            is_mmap = False
        try:
            n = len(buf)
            ls = 0 if buf[:3] == b"Ld " else -1
            if ls == -1:
                hit = buf.find(b"\nLd ", 0)
                ls = hit + 1 if hit != -1 else -1
            while ls != -1:
                nl = buf.find(b"\n", ls)
                if nl == -1:
                    break
                cur = nl + 1
                cwd, argv = None, None
                while cur < n:
                    end = buf.find(b"\n", cur)
                    if end == -1:
                        end = n
                    body_b = buf[cur:end].strip()
                    cur = end + 1
                    if not body_b:
                        break
                    if body_b.startswith(b"cd ") and cwd is None:
                        cwd = shlex.split(body_b[3:].decode("utf-8", errors="replace"))[0]
                    elif argv is None and not body_b.startswith((b"export ", b"builtin-")):
                        try:
                            argv = shlex.split(body_b.decode("utf-8", errors="replace"))
                        except ValueError:
                            argv = None
                if argv and "-o" in argv:
                    out = os.path.realpath(os.path.join(cwd or ".", argv[argv.index("-o") + 1]))
                    if out == want:
                        found = (cwd, argv, True)
                    elif os.path.basename(out) == want_base and ".app/Contents/MacOS/" in out:
                        same_name = (cwd, argv, False)
                if cur >= n:
                    break
                # Check if the line immediately at `cur` starts with `Ld `, else jump to next `\nLd `.
                if buf[cur:cur + 3] == b"Ld ":
                    ls = cur
                else:
                    hit = buf.find(b"\nLd ", cur)
                    ls = hit + 1 if hit != -1 else -1
        finally:
            if is_mmap:
                buf.close()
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
