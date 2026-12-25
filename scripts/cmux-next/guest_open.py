"""On a guest: open a terminal on machine NAME the way `cmux ssh` does over the hub carrier, type, and say what came back.
usage: guest_open.py NAME WANT_HOSTNAME LIMIT HOLD   (one JSON line per event)"""
import json, os, pty, re, select, struct, sys, time, fcntl, termios
name, want, limit, hold = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
t0 = time.time()
def say(**k): print(json.dumps({"t": round(time.time() - t0, 1), **k}), flush=True)
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    cmux = os.path.expanduser("~/.cmux/bin/cmux")
    os.execv(cmux, [cmux, "ssh", name, "--carrier", "--tui"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
buf, ended = b"", None
def pump(seconds):
    global buf, ended
    end = time.time() + seconds
    while time.time() < end and ended is None:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try: data = os.read(fd, 65536)
            except OSError: data = b""
            if not data:
                _, st = os.waitpid(pid, 0); ended = os.waitstatus_to_exitcode(st); return
            buf += data
            if b"\x1b[6n" in data: os.write(fd, b"\x1b[1;1R")
            if b"\x1b[c" in data: os.write(fd, b"\x1b[?62;c")
def text(raw):
    raw = re.sub(rb"\x1b\][^\x07\x1b]*(\x07|\x1b\\)", b"", raw)
    raw = re.sub(rb"\x1b\[[0-9;?<>=]*[ -/]*[@-~]", b" ", raw)
    return re.sub(r"[^\x20-\x7e]+", " ", raw.decode("utf-8", "replace"))
def ask(n, wait):
    global buf
    buf = b""
    try: os.write(fd, f"echo go$((40+{n}))-$(hostname)-end\r".encode())
    except OSError: return False
    end = time.time() + wait
    while time.time() < end and ended is None:
        pump(0.4)
        if f"go{40+n}-{want}-end" in text(buf).replace(" ", ""): return True
    return False
opened = False; n = 1
pump(4)
while ended is None and time.time() - t0 < limit:
    n += 1
    if ask(n, 6): opened = True; break
tail = re.sub(r"\s+", " ", text(buf))[-500:]
say(event="opened" if opened else "not opened", exit=ended, screen=tail)
end = time.time() + hold
while opened and ended is None and time.time() < end:
    n += 1; ok = ask(n, 3); say(event="answers" if ok else "silent"); pump(1)
if opened and hold: say(event="end", exit=ended, screen=re.sub(r"\s+", " ", text(buf))[-300:])
try: os.kill(pid, 9)
except OSError: pass
