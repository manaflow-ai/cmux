#!/usr/bin/env python3
"""Writes N Kitty graphics frames into the terminal it runs in, as fast as the terminal takes them, the way a game or a
video player draws (scripts/cmux-next/kitty-frame-memory.py runs it in a cmux NEXT terminal tab).

  kitty-frame-writer.py MODE FRAMES WIDTHxHEIGHT RESULT PROGRESS

MODE
  same      every frame is `a=T,i=1,p=1` (doom-kitty's shape): the image and placement are replaced each frame
  new       every frame is a new image id, then the previous id is deleted (`a=d,d=I`)
  nodelete  every frame is a new image id and nothing is deleted: only the terminal's storage quota bounds it

Frames are 24-bit RGB (`f=24`), sent in 4096-byte base64 chunks (`m=1`), with `q=2` (no replies) and `C=1` (the
cursor stays). Eight distinct frames are made up front and cycled, so the writer's own cost is a write. PROGRESS gets
one `frames seconds` line every 50 frames; RESULT gets {"frames", "seconds", "fps", "bytes"} after a tcdrain().
"""
import base64, json, os, sys, termios, time

CHUNK = 4096


def frame_pixels(width, height, k):
    row = bytes(((x * 7 + k * 32) & 255) for x in range(width * 3))
    return b"".join(row[(y * 3 + k) % 48:] + row[:(y * 3 + k) % 48] for y in range(height))


def chunks(data):
    return [data[i:i + CHUNK] for i in range(0, len(data), CHUNK)] or [b""]


def frame_bytes(header, b64):
    parts = chunks(b64)
    out = [b"\x1b[H"]
    for n, part in enumerate(parts):
        more = b"1" if n + 1 < len(parts) else b"0"
        control = (header + b",m=" + more) if n == 0 else (b"m=" + more)
        out.append(b"\x1b_G" + control + b";" + part + b"\x1b\\")
    return b"".join(out)


def write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


def main():
    mode, frames, size, result, progress = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
    width, height = (int(v) for v in size.split("x"))
    b64s = [base64.b64encode(frame_pixels(width, height, k)) for k in range(8)]
    fixed = b"a=T,f=24,s=%d,v=%d,q=2,C=1" % (width, height)
    same = [frame_bytes(fixed + b",i=1,p=1", b) for b in b64s] if mode == "same" else None
    fd = 1
    write_all(fd, b"\x1b[?1049h\x1b[?25l")
    sent = 0
    log = open(progress, "w", buffering=1)
    start = time.monotonic()
    for n in range(frames):
        if same is not None:
            data = same[n % 8]
        else:
            image = n + 1
            data = frame_bytes(fixed + b",i=%d,p=1" % image, b64s[n % 8])
            if mode == "new" and n:
                data += b"\x1b_Ga=d,d=I,i=%d,q=2\x1b\\" % (image - 1)
        write_all(fd, data)
        sent += len(data)
        if n % 50 == 49:
            log.write(f"{n + 1} {time.monotonic() - start:.3f}\n")
    termios.tcdrain(fd)
    seconds = time.monotonic() - start
    write_all(fd, b"\x1b_Ga=d,d=A,q=2\x1b\\\x1b[?25h\x1b[?1049l")
    termios.tcdrain(fd)
    with open(result + ".tmp", "w") as f:
        json.dump({"mode": mode, "frames": frames, "size": size, "seconds": round(seconds, 3),
                   "fps": round(frames / seconds, 1), "bytes": sent}, f)
    os.rename(result + ".tmp", result)


if __name__ == "__main__":
    main()
