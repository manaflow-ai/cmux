#!/usr/bin/env python3
"""A loaded host for the scroll-frames lane: does a busy Mac alone make the sidebar's scroll drop frames?

  large_session_host_load.py start --pids FILE [--cpu 40] [--mem-gib 40] [--swap-gib 3] [--seconds 1200]
  large_session_host_load.py stop --pids FILE
  large_session_host_load.py status --pids FILE

start: `--cpu` processes that each spin one core, and (with `--mem-gib` over 0) one that takes memory a GiB at a time,
filled with random bytes so the compressor cannot fold it, until the system's memory pressure level is `warn`
(`kern.memorystatus_vm_pressure_level` 2), or `--swap-gib` of swap is in use, or it holds `--mem-gib`; it then keeps
touching what it holds. It never goes past warn: over that level it gives memory back at once, 4 GiB at a time. It
gives everything back and ends when the disk has under DISK_FLOOR_GIB free (swap files are disk), and is not started
with under DISK_START_GIB free. Every process ends by itself after `--seconds`, whatever happens to its starter.

The pids are written to FILE (the taker's own record, a line of JSON every ten seconds, to FILE.log). stop sends TERM
to each of those pids, one by one, after checking that the pid still runs this file, and to nothing else: no pattern,
no process group. The scroll_frames lane starts it before its scenarios and stops it after them
(`--scroll-host-load CPU,MEM_GIB`), inside the run's own measurement lock, and waits for the Mac to recover before it
returns, so the next run on the Mac does not start on one that is still paging.
"""

from __future__ import annotations

import argparse, ctypes, ctypes.util, json, os, random, signal, subprocess, sys, time

HERE = os.path.abspath(__file__)
DISK_FLOOR_GIB, DISK_START_GIB = 35.0, 40.0
WARN = 2  # kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical

try:
    LIBC = ctypes.CDLL(ctypes.util.find_library("c") or "libc.dylib", use_errno=True)
except OSError:
    LIBC = None


class XswUsage(ctypes.Structure):
    _fields_ = [("total", ctypes.c_uint64), ("avail", ctypes.c_uint64), ("used", ctypes.c_uint64),
                ("pagesize", ctypes.c_uint32), ("encrypted", ctypes.c_int)]


def pressure() -> int:
    """The memory pressure level (1, 2 or 4); 0 when it cannot be read."""
    value, size = ctypes.c_int(0), ctypes.c_size_t(ctypes.sizeof(ctypes.c_int))
    try:
        if LIBC.sysctlbyname(b"kern.memorystatus_vm_pressure_level", ctypes.byref(value), ctypes.byref(size), None, 0) == 0:
            return int(value.value)
    except (AttributeError, OSError):
        pass
    return 0


def swap_gib() -> float:
    usage, size = XswUsage(), ctypes.c_size_t(ctypes.sizeof(XswUsage))
    try:
        if LIBC.sysctlbyname(b"vm.swapusage", ctypes.byref(usage), ctypes.byref(size), None, 0) == 0:
            return usage.used / 2**30
    except (AttributeError, OSError):
        pass
    return 0.0


def disk_free_gib() -> float:
    at = "/System/Volumes/Data" if os.path.isdir("/System/Volumes/Data") else os.path.expanduser("~")
    stat = os.statvfs(at)
    return stat.f_bavail * stat.f_frsize / 2**30


def burn(deadline: float) -> None:
    while time.time() < deadline:
        for _ in range(200000):
            pass


def next_step(level: int, swap: float, disk: float, held: int, cap: int, swap_cap: float) -> str:
    """What the memory taker does next (pure): `quit` under the disk floor, `give4` past warn, `give2` when swap is
    2 GiB over its cap, `take` while the level is under warn, swap under its cap and the cap not held, else `hold`."""
    if disk < DISK_FLOOR_GIB:
        return "quit"
    if level > WARN and held:
        return "give4"
    if swap > swap_cap + 2 and held:
        return "give2"
    if 0 < level < WARN and swap < swap_cap and held < cap:
        return "take"
    return "hold"


def hog(deadline: float, cap_gib: int, swap_cap: float, log: str) -> None:
    held, chunk, most = [], 1 << 30, 0

    def say(what):
        with open(log, "a") as handle:
            handle.write(json.dumps({"t": round(time.time(), 1), "held_gib": len(held), "most_gib": most, "pressure": pressure(),
                                     "swap_gib": round(swap_gib(), 2), "disk_free_gib": round(disk_free_gib(), 1), "what": what}) + "\n")

    block, told = os.urandom(1 << 20), 0.0
    while time.time() < deadline:
        step = next_step(pressure(), swap_gib(), disk_free_gib(), len(held), cap_gib, swap_cap)
        if step == "quit":
            held.clear()
            say(f"the disk has under {DISK_FLOOR_GIB:g} GiB free: gave everything back and ended")
            return
        if step in ("give4", "give2"):
            del held[-int(step[-1]):]
            say("past warn: gave 4 GiB back" if step == "give4" else "swap over its cap: gave 2 GiB back")
        elif step == "take":
            piece = bytearray(chunk)
            for offset in range(0, chunk, 1 << 20):
                piece[offset:offset + (1 << 20)] = block
            held.append(piece)
            most = max(most, len(held))
            if len(held) % 4 == 0:
                say("taking")
            continue  # the next GiB at once: the levels are read before each
        for _ in range(256):  # touch what is held, so it stays wanted
            if held:
                piece = held[random.randrange(len(held))]
                at = random.randrange(0, chunk - 16384)
                piece[at] = (piece[at] + 1) & 255
        if time.time() - told > 10:
            say("holding")
            told = time.time()
        time.sleep(0.1)
    held.clear()
    say("done")


def read(path: str) -> list:
    try:
        with open(path) as handle:
            return [int(line) for line in handle.read().split() if line.strip().isdigit()]
    except OSError:
        return []


def alive(pid: int) -> bool:
    """One of this file's own processes: the pid runs AND its command line names this file."""
    text = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
    return os.path.basename(HERE) in text


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("verb", choices=["start", "stop", "status", "_burn", "_hog"])
    parser.add_argument("--cpu", type=int, default=40)
    parser.add_argument("--mem-gib", type=int, default=40)
    parser.add_argument("--swap-gib", type=float, default=3.0)
    parser.add_argument("--seconds", type=float, default=1200)
    parser.add_argument("--pids", required=True)
    parser.add_argument("--deadline", type=float, default=0)
    opts = parser.parse_args(argv)
    if opts.verb == "_burn":
        burn(opts.deadline)
        return 0
    if opts.verb == "_hog":
        hog(opts.deadline, opts.mem_gib, opts.swap_gib, opts.pids + ".log")
        return 0
    pids = read(opts.pids)
    if opts.verb == "start":
        if any(alive(pid) for pid in pids):
            print(json.dumps({"error": "already running"}))
            return 1
        deadline, started = time.time() + opts.seconds, []
        common = dict(stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        for _ in range(max(0, opts.cpu)):
            started.append(subprocess.Popen([sys.executable, HERE, "_burn", "--pids", opts.pids, "--deadline", str(deadline)], **common).pid)
        memory = opts.mem_gib > 0 and disk_free_gib() >= DISK_START_GIB
        if memory:
            started.append(subprocess.Popen([sys.executable, HERE, "_hog", "--deadline", str(deadline), "--mem-gib", str(opts.mem_gib),
                                             "--swap-gib", str(opts.swap_gib), "--pids", opts.pids], **common).pid)
        with open(opts.pids, "w") as handle:
            handle.write("\n".join(str(pid) for pid in started) + "\n")
        print(json.dumps({"spinners": max(0, opts.cpu), "memory_taker": bool(memory), "mem_gib_cap": opts.mem_gib if memory else 0,
                          "memory_refused": None if memory or opts.mem_gib <= 0 else f"under {DISK_START_GIB:g} GiB of disk free",
                          "seconds": opts.seconds, "pids": len(started)}))
        return 0
    if opts.verb == "status":
        print(json.dumps({"alive": sum(1 for pid in pids if alive(pid)), "of": len(pids), "pressure": pressure(),
                          "swap_gib": round(swap_gib(), 2), "load1": round(os.getloadavg()[0], 1), "disk_free_gib": round(disk_free_gib(), 1)}))
        return 0
    ended = 0
    for pid in pids:
        if alive(pid):
            try:
                os.kill(pid, signal.SIGTERM)
                ended += 1
            except OSError:
                pass
    print(json.dumps({"stopped": ended, "of": len(pids)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
