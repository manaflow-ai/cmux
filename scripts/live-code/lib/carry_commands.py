#!/usr/bin/env python3
"""Every module's compile commands in a live code build's xcodebuild log (scripts/live-code/build.sh).

An incremental build logs only the modules it compiled, and scripts/live-code/patch.py compiles a patch
with its module's command from that log: a module the pass skipped had none ("no frontend compile").
STORE (in the DerivedData, so the seed carries it) keeps each module's last frontend and driver lines;
the modules LOG lacks get theirs appended to LOG, and STORE is rewritten with LOG's newer ones.

  carry_commands.py LOG STORE PATTERN     PATTERN: a regex whose group 1 is the module name
"""
import mmap
import os
import re
import sys


def commands(path, pattern):
    out = {}
    try:
        with open(path, "rb") as f:
            size = os.fstat(f.fileno()).st_size
            if size == 0:
                return out
            try:
                buf = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
                is_mmap = True
            except (OSError, ValueError):
                buf = f.read()
                is_mmap = False
            try:
                pos = 0
                n = len(buf)
                while True:
                    hit = buf.find(b"-module-name ", pos)
                    if hit == -1:
                        break
                    ls = buf.rfind(b"\n", 0, hit) + 1
                    le = buf.find(b"\n", hit)
                    if le == -1:
                        le = n
                    raw = buf[ls:le]
                    pos = le + 1
                    if b"/swift-frontend" in raw or b"builtin-SwiftDriver " in raw:
                        line = raw.decode("utf-8", errors="replace")
                        m = pattern.search(line)
                        if m and ("/swift-frontend" in line or line.lstrip().startswith("builtin-SwiftDriver ")):
                            out.setdefault(m.group(1), []).append(line + "\n")
                    if pos >= n:
                        break
            finally:
                if is_mmap:
                    buf.close()
    except OSError:
        pass
    return out


def main():
    log, store, pattern = sys.argv[1], sys.argv[2], re.compile(sys.argv[3])
    new, old = commands(log, pattern), commands(store, pattern)
    carried = {m: lines for m, lines in old.items() if m not in new}
    if carried:
        with open(log, "a") as f:
            for lines in carried.values():
                f.writelines(lines)
        print(f"live-code build: {len(carried)} module(s) not compiled this pass keep their last commands "
              f"({', '.join(sorted(carried))})")
    temp = f"{store}.{os.getpid()}.tmp"
    with open(temp, "w") as f:
        for lines in {**carried, **new}.values():
            f.writelines(lines)
    os.replace(temp, store)


if __name__ == "__main__":
    main()
