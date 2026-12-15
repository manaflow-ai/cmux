#!/usr/bin/env python3
"""Check a doom-kitty output capture for valid kitty graphics escapes.

  verify_kitty.py CAPTURE_FILE
  verify_kitty.py --run DOOM_KITTY WAD SECONDS CAPTURE_FILE   (runs it on a pty)

Checks: every APC is ESC _ G ... ESC \\; each image transmission starts with
a=T,f=24|32,s=640,v=400,i=1,p=1 and m=1, continues with m=1 chunks and ends
with m=0; every payload is <= 4096 bytes of valid base64; the decoded frame is
exactly s*v*bytes-per-pixel; the image id never changes (no leaked images).
"""
import base64
import os
import pty
import re
import select
import subprocess
import sys
import time

APC = re.compile(rb"\x1b_G([^;\x1b]*)(?:;([^\x1b]*))?\x1b\\")


def capture(exe, wad, seconds, path):
    master, slave = pty.openpty()
    proc = subprocess.Popen([exe, "-iwad", wad, "-nogui"], stdin=slave,
                            stdout=slave, stderr=subprocess.DEVNULL,
                            close_fds=True, cwd=os.path.dirname(path) or ".")
    os.close(slave)
    end = time.monotonic() + seconds
    with open(path, "wb") as f:
        while time.monotonic() < end:
            r, _, _ = select.select([master], [], [], 0.2)
            if r:
                try:
                    f.write(os.read(master, 1 << 20))
                except OSError:
                    break
        proc.terminate()
        # keep draining while it exits: the child blocks on a full pty
        # otherwise and never gets to write its restore sequence
        stop = time.monotonic() + 5
        while time.monotonic() < stop:
            r, _, _ = select.select([master], [], [], 0.2)
            if r:
                try:
                    chunk = os.read(master, 1 << 20)
                except OSError:
                    break
                if not chunk:
                    break
                f.write(chunk)
            elif proc.poll() is not None:
                break
        if proc.poll() is None:
            proc.kill()
        proc.wait()
    os.close(master)


def verify(path):
    data = open(path, "rb").read()
    frames, ids, errors = 0, set(), []
    state = None  # (keys, payload parts)
    deletes = 0
    for m in APC.finditer(data):
        keys = dict(kv.split(b"=", 1) for kv in m.group(1).split(b",") if b"=" in kv)
        payload = m.group(2) or b""
        if keys.get(b"a") == b"d":
            deletes += 1
            continue
        if len(payload) > 4096:
            errors.append("chunk > 4096 bytes")
        if state is None:
            if keys.get(b"a") != b"T":
                errors.append("first chunk without a=T: %r" % m.group(1))
                continue
            for k, want in ((b"s", b"640"), (b"v", b"400"), (b"i", b"1"), (b"p", b"1")):
                if keys.get(k) != want:
                    errors.append("bad %s=%r" % (k.decode(), keys.get(k)))
            if keys.get(b"f") not in (b"24", b"32"):
                errors.append("bad f=%r" % keys.get(b"f"))
            ids.add(keys.get(b"i"))
            state = (keys, [payload])
        else:
            if set(keys) - {b"m"}:
                errors.append("continuation chunk has extra keys %r" % m.group(1))
            state[1].append(payload)
        if keys.get(b"m") == b"0":
            k0, parts = state
            raw = base64.b64decode(b"".join(parts), validate=True)
            bpp = 3 if k0[b"f"] == b"24" else 4
            if len(raw) != int(k0[b"s"]) * int(k0[b"v"]) * bpp:
                errors.append("frame %d decodes to %d bytes" % (frames, len(raw)))
            frames += 1
            state = None
        elif keys.get(b"m") != b"1":
            errors.append("chunk without m=0/1")
    if state is not None:
        errors.append("capture ends inside a transmission (cut by the timeout)")
    print("capture %s: %d bytes, %d complete frames, image ids %s, deletes %d"
          % (path, len(data), frames, sorted(i.decode() for i in ids if i), deletes))
    uniq = sorted(set(errors))
    for e in uniq[:10]:
        print("  problem:", e)
    hard = [e for e in uniq if "cut by the timeout" not in e]
    ok = frames > 0 and not hard and ids == {b"1"}
    print("VALID" if ok else "INVALID")
    return ok


if __name__ == "__main__":
    if sys.argv[1] == "--run":
        capture(sys.argv[2], sys.argv[3], float(sys.argv[4]), sys.argv[5])
        path = sys.argv[5]
    else:
        path = sys.argv[1]
    sys.exit(0 if verify(path) else 1)
