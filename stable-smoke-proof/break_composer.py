#!/usr/bin/env python3
"""Proof branch only: make the dry run's ad-hoc app start with a composer that takes no picture.

The page draws as before. It no longer knows the one command that puts a file from the app into the composer, so
the launch smoke must go red on "its composer does not hold the picture". Usage: break_composer.py APP
"""
import sys
import zlib
from pathlib import Path

COMMAND, BROKEN = b'"attachExternal"', b'"attachExternaX"'
pages = [p for p in Path(sys.argv[1]).rglob("agent-pane") if p.is_dir()]
if len(pages) != 1:
    sys.exit(f"expected one agent-pane folder, found {len(pages)}")
changed = 0
for path in sorted(pages[0].rglob("*")):
    if not path.is_file() or not path.name.endswith((".js", ".js.deflate")):
        continue
    packed = path.name.endswith(".deflate")
    data = path.read_bytes()
    text = zlib.decompress(data, -15) if packed else data
    count = text.count(COMMAND)
    if not count:
        continue
    text = text.replace(COMMAND, BROKEN)
    if packed:
        coder = zlib.compressobj(9, zlib.DEFLATED, -15)
        text = coder.compress(text) + coder.flush()
    path.write_bytes(text)
    changed += count
    print(f"{path.relative_to(pages[0])}: {count} place(s)")
if not changed:
    sys.exit("the page does not name the attach command; nothing was broken")
