#!/usr/bin/env python3
"""A full-screen program that records every size its terminal gives it, run inside a cmux terminal by
`reveal-winsize.py` (a stand-in for an attached Claude Code session; no Claude involved).

It writes one JSON line per event to LOG:
  {"ev": "start", "t": T, "rows": R, "cols": C}       its first size
  {"ev": "winsize", "t": T, "rows": R, "cols": C}     a sampler thread read a new size (TIOCGWINSZ every 0.5 ms)
  {"ev": "sigwinch", "t": T, "rows": R, "cols": C}    a SIGWINCH came; the size read in the handler
  {"ev": "redraw", "t": T, "rows": R, "cols": C}      it repainted its whole screen at that size
T is time.monotonic() in seconds.

`--tui` (the default) draws on the alternate screen: a header row, numbered body rows and a status row on the
last row, with the cursor parked on that last row, as an agent's prompt sits at the bottom. It redraws the whole
screen only when the size it reads REPEAT_MS after a SIGWINCH differs from the size it last drew (Ink-style
debounce: a size that bounced back is not a change to it), and every TICK_MS it rewrites the status row in place
(absolute cursor position, the row it believes is last). A terminal that moved its rows during a bounce the
program never saw leaves the old status row visible above the new one: the corruption the report describes.
`--record` only records (no drawing).
"""

import argparse, fcntl, json, os, signal, struct, sys, termios, threading, time

REPEAT_MS = 80
TICK_MS = 250


def winsize(fd):
    rows, cols, _, _ = struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8))
    return rows, cols


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("log")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--tui", action="store_true", default=True)
    mode.add_argument("--record", action="store_true")
    parser.add_argument("--ready", help="a file made once the first screen is drawn")
    parser.add_argument("--debounce-ms", type=int, default=REPEAT_MS,
                        help="how long after a SIGWINCH it reads its size again (a bounce shorter than this is no change)")
    opts = parser.parse_args()
    fd = sys.stdout.fileno()
    out = open(opts.log, "a", buffering=1)
    lock = threading.Lock()

    def log(ev, size):
        with lock:
            out.write(json.dumps({"ev": ev, "t": round(time.monotonic(), 6), "rows": size[0], "cols": size[1]}) + "\n")

    drawn = [None]
    ticks = [0]
    write_lock = threading.Lock()

    def write(text):
        with write_lock:
            os.write(fd, text.encode())

    def status_line(cols):
        text = f" status: auto mode on (shift+tab to cycle)  tick {ticks[0]}"
        return text[:cols]

    def redraw(size):
        rows, cols = size
        drawn[0] = size
        parts = ["\x1b[?25l\x1b[H\x1b[2J", f"\x1b[1;1H\x1b[7m{' reveal-winsize probe '.ljust(cols)[:cols]}\x1b[0m"]
        for row in range(2, rows - 1):
            parts.append(f"\x1b[{row};1H{f'  body row {row:3d}  {rows}x{cols}'[:cols]}")
        parts.append(f"\x1b[{rows - 1};1H{('-' * cols)[:cols]}")
        parts.append(f"\x1b[{rows};1H\x1b[2K{status_line(cols)}\x1b[{rows};1H")
        write("".join(parts))
        log("redraw", size)

    start = winsize(fd)
    log("start", start)
    if opts.record:
        pass
    else:
        write("\x1b[?1049h")
        redraw(start)
    if opts.ready:
        open(opts.ready, "w").close()

    pending = [None]

    def check_after_debounce():
        size = winsize(fd)
        if not opts.record and size != drawn[0]:
            redraw(size)

    def on_winch(_sig, _frame):
        size = winsize(fd)
        log("sigwinch", size)
        if pending[0] is not None:
            pending[0].cancel()
        pending[0] = threading.Timer(opts.debounce_ms / 1000, check_after_debounce)
        pending[0].daemon = True
        pending[0].start()

    signal.signal(signal.SIGWINCH, on_winch)

    def sample():
        last = start
        while True:
            size = winsize(fd)
            if size != last:
                log("winsize", size)
                last = size
            time.sleep(0.0005)

    threading.Thread(target=sample, daemon=True).start()

    def tick():
        while True:
            time.sleep(TICK_MS / 1000)
            if opts.record or drawn[0] is None:
                continue
            ticks[0] += 1
            rows, cols = drawn[0]
            write(f"\x1b[{rows};1H\x1b[2K{status_line(cols)}\x1b[{rows};1H")

    threading.Thread(target=tick, daemon=True).start()
    try:
        while True:
            signal.pause()
    except KeyboardInterrupt:
        pass
    finally:
        if not opts.record:
            write("\x1b[?1049l\x1b[?25h")


if __name__ == "__main__":
    main()
